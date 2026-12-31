import AppKit
import CoreMedia
@testable import FluidVoice_Debug
import PichiCallObservation
import XCTest

@MainActor
final class MeetingVideoWindowObservationTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture
    private weak var observed: MeetingVideoWindowObservation?

    func testVideoAloneFindsTheWindowOnTheSlowScheduleAndEndsIt() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        XCTAssertEqual(service.activeMicrophoneObservationCount, 0)
        XCTAssertFalse(service.hasDetectionDriver)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)

        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        XCTAssertEqual(observation.status, .source(.window(Fixture.window)))

        observation.stop()
        XCTAssertNil(service.pollingIntervalNanoseconds)
        let requests = world.requests.count, lookups = world.lookups
        await self.run(service, from: 2, through: 60)
        observation.start()
        await self.run(service, from: 62, through: 120)
        XCTAssertEqual(world.requests.count, requests)
        XCTAssertEqual(world.lookups, lookups)
        XCTAssertNil(service.pollingIntervalNanoseconds)
        XCTAssertEqual(world.readerClears, 1)
        XCTAssertEqual(changes.values.count, 1)
    }

    func testTheSharedScheduleReachesTheObservationByItself() async throws {
        let world = VideoWindowTestWorld(), service = MeetingCallObservationService()
        world.show(["Leave"])
        let found = self.expectation(description: "window found")
        let observation = try MeetingVideoWindowObservation(service: service, application: nil, sources: world.sources()) { _ in found.fulfill() }
        observation.start()
        await self.fulfillment(of: [found], timeout: 5)
        XCTAssertEqual(observation.status, .source(.window(Fixture.window)))
        await service.shutdown()
    }

    func testSearchSlowsDownAfterHalfAMinuteAtAnyScheduleSpeed() async throws {
        for step in [2.0, 0.25] {
            let world = VideoWindowTestWorld(), service = self.service()
            let (observation, changes) = try self.observe(world, service)
            await self.run(service, from: 0, through: 29.75, step: step)
            XCTAssertEqual(world.requests.count, 15, "step \(step)")
            await self.run(service, from: 30, through: 120, step: step)
            XCTAssertEqual(world.requests.count, 25, "step \(step)")
            XCTAssertEqual(world.lookups, 25, "step \(step)")
            XCTAssertTrue(world.requests.allSatisfy { $0 == nil })
            XCTAssertEqual(changes.values, [])
            observation.stop()
        }
    }

    func testAFoundWindowIsOnlyCheckedByItsNumberEveryTenSeconds() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        world.show([])
        await self.run(service, from: 0.25, through: 60, step: 0.25)
        XCTAssertEqual(world.requests, [nil, 7, 7, 7, 7, 7, 7])
        XCTAssertEqual(world.windowChecks, 6)
        XCTAssertEqual(world.lookups, 1)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        observation.stop()
    }

    func testAnEndedCallStartsTheSearchFromTheBeginning() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 48)
        world.show(["Leave"])
        await self.run(service, from: 50, through: 50)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        world.show(["Join"])
        await self.run(service, from: 52, through: 60)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .waiting])
        let requests = world.requests.count
        await self.run(service, from: 62, through: 90)
        XCTAssertEqual(world.requests.count, requests + 15)
        world.show(["Leave"])
        await self.run(service, from: 92, through: 102)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .waiting, .source(.window(Fixture.window))])
        observation.stop()
    }

    func testAWindowThatNoLongerExistsIsLostWithoutReadingButtons() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        world.windowExists = nil
        await self.run(service, from: 10, through: 10)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        world.windowExists = false
        await self.run(service, from: 20, through: 20)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .waiting])
        XCTAssertEqual(world.requests, [nil, 7])
        observation.stop()
    }

    func testAnUnansweredProgramPostponesTheChoiceButKeepsAFoundWindow() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.other, 50)]
        world.show(["Leave"])
        world.show(nil, processID: 50)
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        XCTAssertEqual(changes.values, [])
        world.show(["Leave"], processID: 50)
        await self.run(service, from: 6, through: 6)
        XCTAssertEqual(changes.values, [])
        world.show([], processID: 50)
        await self.run(service, from: 8, through: 8)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        world.show(nil)
        await self.run(service, from: 10, through: 40)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        observation.stop()
    }

    func testARecordedProgramWithoutVideoCostsNothing() async throws {
        for bundle in [Fixture.silent, Fixture.browser] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.show(["Leave"])
            let (observation, changes) = try self.observe(world, service, application: Fixture.selection(bundle, processID: 42))
            XCTAssertNil(service.pollingIntervalNanoseconds, bundle)
            await self.run(service, from: 0, through: 60)
            XCTAssertEqual(world.lookups, 0, bundle)
            XCTAssertEqual(world.requests.count, 0, bundle)
            XCTAssertEqual(changes.values, [])
            observation.stop()
        }
    }

    func testMissingAccessibilityIsReportedOnceAndRecoversQuickly() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.accessibilityTrusted = false
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 60)
        XCTAssertEqual(changes.values, [.accessibilityDenied])
        XCTAssertEqual(world.requests.count, 0)
        XCTAssertEqual(world.lookups, 0)
        world.accessibilityTrusted = true
        await self.run(service, from: 62, through: 70)
        XCTAssertEqual(changes.values, [.accessibilityDenied, .waiting])
        XCTAssertEqual(world.requests.count, 1)
        await self.run(service, from: 72, through: 80)
        XCTAssertEqual(world.requests.count, 6)
        observation.stop()
    }

    func testASlowAnswerIsNeitherOverlappedNorDeliveredAfterStop() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let asked = self.expectation(description: "first request")
        world.holdAnswers { asked.fulfill() }
        let (first, firstChanges) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        let pending = service.videoWindowPoll
        for tick in 1...20 { service.pollOnce(at: Double(tick) * 2) }
        XCTAssertEqual(service.videoWindowPoll, pending, "No second request while the first is open")
        first.stop()
        let (second, secondChanges) = try self.observe(world, service)
        service.pollOnce(at: 42)
        XCTAssertEqual(service.videoWindowPoll, pending, "A new observation waits for the old request")
        XCTAssertEqual(world.requests.count, 1)

        world.releaseAnswers()
        await pending?.value
        XCTAssertEqual(firstChanges.values, [])
        await self.run(service, from: 44, through: 44)
        XCTAssertEqual(world.requests.count, 2)
        XCTAssertEqual(firstChanges.values, [])
        XCTAssertEqual(secondChanges.values, [.source(.window(Fixture.window))])
        second.stop()
    }

    func testStoppingBetweenProgramsAsksNoFurtherOne() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.other, 50)]
        let asked = self.expectation(description: "first program")
        world.holdAnswers { asked.fulfill() }
        let (observation, _) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        observation.stop()
        let pending = service.videoWindowPoll
        world.releaseAnswers()
        await pending?.value
        XCTAssertEqual(world.requests.count, 1)
    }

    func testShutdownEndsTheObservationAndClearsItsReader() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let asked = self.expectation(description: "request")
        world.holdAnswers { asked.fulfill() }
        let (observation, changes) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        let cleared = self.expectation(description: "reader cleared")
        world.onClear = { cleared.fulfill() }
        let shutdown = Task { await service.shutdown() }
        await self.fulfillment(of: [cleared], timeout: 5)
        XCTAssertNotNil(service.videoWindowPoll)
        world.releaseAnswers()
        await shutdown.value
        XCTAssertNil(service.videoWindowPoll)
        XCTAssertNil(service.pollingIntervalNanoseconds)
        await self.run(service, from: 2, through: 40)
        XCTAssertEqual(world.requests.count, 1)
        XCTAssertEqual(world.readerClears, 1)
        XCTAssertEqual(changes.values, [])
        XCTAssertEqual(observation.status, .waiting)
    }

    func testAForgottenObservationStopsThePolling() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        var observation: MeetingVideoWindowObservation? = try .init(service: service, application: nil, sources: world.sources()) { _ in }
        observation?.start()
        XCTAssertNotNil(service.pollingIntervalNanoseconds)
        observation = nil
        XCTAssertNil(service.pollingIntervalNanoseconds)
        await self.run(service, from: 0, through: 20)
        XCTAssertEqual(world.lookups, 0)
    }

    func testVideoNeitherSlowsNorCrowdsTheMicrophone() async throws {
        let polls = VideoWindowTestMicrophone()
        let service = MeetingCallObservationService(automaticScheduling: false, microphoneFactory: { _, _, _, _ in polls }, keyListenerFactory: { _ in VideoWindowTestKeys() })
        let world = VideoWindowTestWorld()
        let asked = self.expectation(description: "video request")
        world.holdAnswers { asked.fulfill() }
        let microphone = service.makeMicrophoneObservation(application: nil) { _ in }
        try microphone.start()
        let (observation, _) = try self.observe(world, service)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        for tick in 1..<40 { service.pollOnce(at: Double(tick) * 0.25) }
        XCTAssertEqual(polls.count, 40)
        XCTAssertEqual(world.requests.count, 1)
        let pending = service.videoWindowPoll
        world.releaseAnswers()
        await pending?.value
        await microphone.stop()
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)
        observation.stop()

        let reader = MeetingVideoWindowSources().reader as AnyObject
        XCTAssertFalse(reader === MeetingCommunicationAXProbe.shared)
        XCTAssertTrue(reader === MeetingCommunicationAXProbe.callWindow)
    }

    func testAModuleThatNamesItsFrameIsFollowedWhileItShares() async throws {
        let world = VideoWindowTestWorld(), service = self.service(), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        world.show(["Leave"])
        world.sharingFrameTitle = Fixture.frameTitle
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        let call = MeetingVideoWindowStatus.source(.window(Fixture.window))
        XCTAssertEqual(changes.values, [call])

        world.isOnScreen = false
        world.windows = [Fixture.frame()]
        await self.run(service, from: 6, through: 12)
        XCTAssertEqual(changes.values, [call, .shared(Fixture.display)])
        XCTAssertEqual(observation.status, .shared(Fixture.display))

        world.windows = [Fixture.frame(area), Fixture.sharedRow(area)]
        await self.run(service, from: 14, through: 16)
        world.windows = [Fixture.frame(area), Fixture.sharedRow(area.offsetBy(dx: 90, dy: 0))]
        await self.run(service, from: 18, through: 22)
        XCTAssertEqual(changes.values, [call, .shared(Fixture.display), .shared(.window(Fixture.shared))])

        world.isOnScreen = true
        await self.run(service, from: 24, through: 32)
        XCTAssertEqual(changes.values, [call, .shared(Fixture.display), .shared(.window(Fixture.shared)), call])
        observation.stop()
    }

    func testATeamsCallIsRecordedThroughSharingAWindowAndTheScreen() async throws {
        let teams = "com.microsoft.teams2", title = "Sharing Indicator", area = CGRect(x: 361, y: 95, width: 1086, height: 750)
        func leave(_ role: String) -> CommunicationControlSnapshot { .init(role: role, identifier: "hangup-button", labels: ["Выйти"]) }
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(teams, 42)]
        world.controls = [.init(role: "AXButton", identifier: "prejoin-join-button", labels: ["Присоединиться"])]
        let (observation, changes) = try self.observe(world, service, modules: MeetingCommunicationModuleHost.snapshot)
        await self.run(service, from: 0, through: 4)
        XCTAssertEqual(changes.values, [])

        world.controls = [leave("AXButton")]
        await self.run(service, from: 6, through: 6)
        let call = MeetingVideoWindowStatus.source(.window(.init(windowID: 7, processID: 42, bundleIdentifier: teams)))
        XCTAssertEqual(changes.values, [call])
        world.controls = []
        await self.run(service, from: 8, through: 30)
        XCTAssertEqual(changes.values, [call], "The choice of what to share hides the button")

        world.controls = [leave("AXPopUpButton")]
        world.share([Fixture.frame(area, title: title, layer: 0), Fixture.sharedRow(area)])
        await self.run(service, from: 32, through: 44)
        world.share([Fixture.frame(title: title)])
        await self.run(service, from: 46, through: 58)
        let display = MeetingVideoSource.display(.init(displayID: 1, callProcessID: 42, callBundleIdentifier: teams))
        XCTAssertEqual(changes.values, [call, .shared(.window(Fixture.shared)), .shared(display)])

        world.isOnScreen = true
        await self.run(service, from: 60, through: 60)
        XCTAssertEqual(changes.values.last, call, "The frame outlives the sharing")
        XCTAssertEqual(changes.values.count, 4)
        observation.stop()
    }

    func testAppsWithoutAKnownFrameRecordTheirCallWindowAndNeverTheScreen() async throws {
        let apps = [
            ("Cisco-Systems.Spark", "Leave meeting"),
        ]
        for (bundle, label) in apps {
            let world = VideoWindowTestWorld(), service = self.service()
            world.owners = [Fixture.owner(bundle, 42)]
            world.share([Fixture.frame(title: "Sharing Indicator"), Fixture.frame(title: "Annotation - Zoom")])
            let (observation, changes) = try self.observe(world, service, modules: MeetingCommunicationModuleHost.snapshot)
            await self.run(service, from: 0, through: 10)
            XCTAssertEqual(changes.values, [], bundle)
            world.show([label])
            await self.run(service, from: 12, through: 40)
            let call = MeetingCallWindow(windowID: 7, processID: 42, bundleIdentifier: bundle)
            XCTAssertEqual(changes.values, [.source(.window(call))], bundle)
            observation.stop()
        }
    }

    func testSlackAndTelegramCallsAreNotRecordedByThemselves() async throws {
        for (bundle, label) in [("com.tinyspeck.slackmacgap", "Leave huddle"), ("ru.keepcoder.Telegram", "End call")] {
            for application in [nil, Fixture.selection(bundle, processID: 42)] {
                let world = VideoWindowTestWorld(), service = self.service()
                world.owners = [Fixture.owner(bundle, 42)]
                world.show([label])
                let (observation, changes) = try self.observe(
                    world,
                    service,
                    application: application,
                    modules: MeetingCommunicationModuleHost.snapshot
                )
                await self.run(service, from: 0, through: 40)
                XCTAssertEqual(changes.values, [], bundle)
                XCTAssertEqual(world.requests.count, 0, bundle)
                observation.stop()
            }
        }
    }

    func testTheDetectedWindowIsReadAloneAndTakenWhenItShowsTheCall() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.windowButtons = [7: ["Leave"], 8: []]
        let (observation, changes) = try self.observe(world, service, application: self.detected(7))
        await self.run(service, from: 0, through: 8)
        XCTAssertEqual(world.requests, [7])
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        observation.stop()
    }

    func testADetectedWindowWithoutTheCallLeadsToTheSearchAndIsNotAskedFirstAgain() async throws {
        for hint in [UInt32(8), 99] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = [7: [], 8: ["Reply"]]
            let (observation, changes) = try self.observe(world, service, application: self.detected(hint))
            await self.run(service, from: 0, through: 0)
            XCTAssertEqual(world.requests, hint == 8 ? [8, 7] : [7, 8], "\(hint)")
            XCTAssertEqual(changes.values, [], "\(hint)")
            world.windowButtons = [7: ["Leave"], 8: ["Reply"]]
            await self.run(service, from: 2, through: 2)
            XCTAssertEqual(Array(world.requests.dropFirst(2)), [7, 8], "\(hint)")
            XCTAssertEqual(changes.values, [.source(.window(Fixture.window))], "\(hint)")
            observation.stop()
        }
    }

    func testTheDetectedWindowDecidesBetweenTwoCallsUntilItWasRejected() async throws {
        let detected = MeetingVideoWindowStatus.source(.window(.init(windowID: 8, processID: 42, bundleIdentifier: Fixture.calls)))
        let cases: [(name: String, application: MeetingApplicationIdentity?, rejected: Bool, expected: [MeetingVideoWindowStatus])] = [
            ("detected", self.detected(8), false, [detected]),
            ("rejected", self.detected(8), true, []),
            ("chosen by hand", Fixture.selection(processID: 42), false, []),
        ]
        for (name, application, rejected, expected) in cases {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = rejected ? [7: [], 8: []] : [7: ["Leave"], 8: ["Leave"]]
            let (observation, changes) = try self.observe(world, service, application: application)
            await self.run(service, from: 0, through: 0)
            world.windowButtons = [7: ["Leave"], 8: ["Leave"]]
            await self.run(service, from: 2, through: 6)
            XCTAssertEqual(changes.values, expected, name)
            observation.stop()
        }
    }

    func testWindowsWithOneFrameAreReadTogetherAndTheDetectedOneDecides() async throws {
        for (application, windowID) in [(self.detected(8), UInt32(8)), (Fixture.selection(processID: 42), nil)] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = [7: ["Leave"], 8: ["Leave"]]
            world.windowsCoincide = true
            let (observation, changes) = try self.observe(world, service, application: application)
            await self.run(service, from: 0, through: 0)
            XCTAssertEqual(world.requests, [nil])
            let window = windowID.map { MeetingCallWindow(windowID: $0, processID: 42, bundleIdentifier: Fixture.calls) }
            XCTAssertEqual(changes.values, window.map { [.source(.window($0))] } ?? [])
            observation.stop()
        }
    }

    func testAWindowThatGivesNoAnswerDoesNotHideTheCall() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.windowButtons = [6: ["Chat"], 7: ["Leave"]]
        world.silentWindows = [6]
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(world.requests, [6, 7])
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        await self.run(service, from: 2, through: 10)
        XCTAssertEqual(world.requests, [6, 7, 7], "The found window is only checked by its number")
        observation.stop()
    }

    func testASilentDetectedWindowIsAwaitedTwiceBeforeAnotherOneIsTaken() async throws {
        let detected = MeetingVideoWindowStatus.source(.window(.init(windowID: 6, processID: 42, bundleIdentifier: Fixture.calls)))
        for answers in [false, true] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = [6: ["Leave"], 7: ["Leave"]]
            world.silentWindows = [6]
            let (observation, changes) = try self.observe(world, service, application: self.detected(6))
            await self.run(service, from: 0, through: 2)
            XCTAssertEqual(world.requests, [6, 6])
            XCTAssertEqual(changes.values, [])
            if answers { world.silentWindows = [] }
            await self.run(service, from: 4, through: 4)
            XCTAssertEqual(world.requests, answers ? [6, 6, 6] : [6, 6, 6, 7])
            XCTAssertEqual(changes.values, [answers ? detected : .source(.window(Fixture.window))])
            observation.stop()
        }
    }

    func testTheChosenWindowIsLeftOnlyForACallInAnotherWindow() async throws {
        let call = MeetingVideoWindowStatus.source(.window(Fixture.window))
        let moved = MeetingVideoWindowStatus.source(.window(.init(windowID: 8, processID: 42, bundleIdentifier: Fixture.calls)))
        let cases: [(name: String, buttons: [UInt32: [String]], silent: Set<UInt32>, expected: [MeetingVideoWindowStatus])] = [
            ("no buttons anywhere", [6: [], 7: [], 8: []], [], [call]),
            ("still the call", [6: [], 7: ["Leave"], 8: ["Leave"]], [], [call]),
            ("no answer", [6: [], 7: [], 8: ["Leave"]], [7], [call]),
            ("two other calls", [6: ["Leave"], 7: [], 8: ["Leave"]], [], [call]),
            ("the call moved", [6: [], 7: [], 8: ["Leave"]], [], [call, moved]),
        ]
        for (name, buttons, silent, expected) in cases {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = [6: [], 7: ["Leave"], 8: []]
            let (observation, changes) = try self.observe(world, service)
            await self.run(service, from: 0, through: 0)
            world.windowButtons = buttons
            world.silentWindows = silent
            await self.run(service, from: 2, through: 10)
            XCTAssertEqual(changes.values, expected, name)
            observation.stop()
        }
    }

    func testAProgramWithoutAnyAnswerIsAskedAgainOnTheSchedule() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.other, 50)]
        world.windowButtons = [6: [], 7: ["Leave"]]
        world.silentWindows = [6, 7]
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 3.5, step: 0.5)
        XCTAssertEqual(world.requests, [6, 7, 6, 7], "The next program is not asked before this one answers")
        XCTAssertEqual(changes.values, [])
        world.owners = [Fixture.owner(Fixture.calls, 42)]
        world.silentWindows = []
        await self.run(service, from: 4, through: 4)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        observation.stop()
    }

    func testStoppingBetweenWindowsAsksNoFurtherOne() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.windowButtons = [6: [], 7: ["Leave"]]
        let asked = self.expectation(description: "first window")
        world.holdAnswers { asked.fulfill() }
        let (observation, changes) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        observation.stop()
        let pending = service.videoWindowPoll
        world.releaseAnswers()
        await pending?.value
        XCTAssertEqual(world.requests, [6])
        XCTAssertEqual(changes.values, [])
    }

    func testAZoomCallIsFoundBesideItsHomeWindow() async throws {
        let world = VideoWindowTestWorld(), service = self.service(), zoom = "us.zoom.xos"
        world.owners = [Fixture.owner(zoom, 42)]
        world.windowButtons = [6: ["End meeting"], 7: ["End meeting"]]
        world.windowIdentifiers = [7: "zm.meeting.window.main"]
        let (observation, changes) = try self.observe(world, service, modules: MeetingCommunicationModuleHost.snapshot)
        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(world.requests, [6, 7])
        XCTAssertEqual(changes.values, [.source(.window(.init(windowID: 7, processID: 42, bundleIdentifier: zoom)))])
        observation.stop()
    }

    func testWithoutADetectedWindowOfTheRunningProgramAllWindowsAreRead() async throws {
        var all = self.detected(8), restarted = self.detected(8)
        all.capturesAllInstances = true
        restarted.processID = 41
        for application in [nil, Fixture.selection(processID: 42), all, restarted] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.windowButtons = [7: ["Leave"], 8: []]
            let (observation, changes) = try self.observe(world, service, application: application)
            await self.run(service, from: 0, through: 0)
            XCTAssertEqual(world.requests, [7, 8])
            XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
            observation.stop()
        }
    }

    func testAModuleWithoutAFrameTitleNeverAsksAboutSharing() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        world.isOnScreen = false
        world.windows = [Fixture.frame()]
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 60, step: 0.25)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        XCTAssertEqual(world.screenRequests, [0, 0, 0])
        observation.stop()
    }

    func testSharingIsCheckedAtMostOnceASecondAtAnyScheduleSpeed() async throws {
        let states: [(name: String, isOnScreen: Bool, windows: [MeetingVideoListedWindow])] = [
            ("visible", true, []), ("minimized", false, []), ("sharing", false, [Fixture.frame()]),
        ]
        for (step, checks) in [(0.25, 60), (2, 30)] {
            for state in states {
                let world = VideoWindowTestWorld(), service = self.service(), name = "\(state.name) \(step)"
                world.sharingFrameTitle = Fixture.frameTitle
                world.isOnScreen = state.isOnScreen
                world.windows = state.windows
                let (observation, _) = try self.observe(world, service)
                await self.run(service, from: 0, through: 0)
                XCTAssertEqual(world.screenRequests, [0, 1, 1], "Without a call window only the frame is looked for")
                world.show(["Leave"])
                await self.run(service, from: 2, through: 2)
                let lists = state.isOnScreen ? 2 : checks + 2
                await self.run(service, from: 2 + step, through: 62, step: step)
                XCTAssertEqual(world.screenRequests, [checks, lists, lists], name)
                XCTAssertEqual(world.requests, [nil, nil, 7, 7, 7, 7, 7, 7], name)
                XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000, name)

                observation.stop()
                await self.run(service, from: 63, through: 90, step: step)
                XCTAssertEqual(world.screenRequests, [checks, lists, lists], name)
                XCTAssertNil(service.pollingIntervalNanoseconds, name)
            }
        }
    }

    func testAnySystemSilenceWhileSharingReturnsToTheCallWindowUntilTheNextCheck() async throws {
        let silences: [(String, (VideoWindowTestWorld) -> Void)] = [
            ("window", { $0.isOnScreen = nil }), ("list", { $0.windows = nil }), ("monitors", { $0.monitors = nil }),
        ]
        for (name, silence) in silences {
            let world = VideoWindowTestWorld(), service = self.service()
            let (observation, changes) = try await self.share(world, service)
            silence(world)
            await self.run(service, from: 4, through: 4)
            XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .shared(Fixture.display), .source(.window(Fixture.window))], name)
            world.isOnScreen = false
            world.windows = [Fixture.frame()]
            world.monitors = [Fixture.monitor]
            await self.run(service, from: 6, through: 6)
            XCTAssertEqual(observation.status, .shared(Fixture.display), name)
            observation.stop()
        }
    }

    func testTheEndOfTheCallEndsWhatWasShared() async throws {
        let ends: [(String, MeetingVideoWindowStatus, (VideoWindowTestWorld) -> Void)] = [
            ("ended", .waiting, { $0.show(["Rejoin"]) }),
            ("closed", .waiting, { $0.windowExists = false; $0.show([]) }),
            ("access taken away", .accessibilityDenied, { $0.accessibilityTrusted = false }),
        ]
        for (name, status, end) in ends {
            let world = VideoWindowTestWorld(), service = self.service()
            let (observation, changes) = try await self.share(world, service)
            end(world)
            await self.run(service, from: 4, through: 10)
            XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .shared(Fixture.display), status], name)
            let asked = world.screenRequests
            world.windows = [Fixture.sharedRow(Fixture.monitor.frame)]
            await self.run(service, from: 12, through: 20)
            XCTAssertEqual(changes.values.count, 3, name)
            XCTAssertEqual(world.screenRequests[0], asked[0], name)
            world.windows = [Fixture.frame()]
            await self.run(service, from: 22, through: 30)
            if status == .accessibilityDenied {
                XCTAssertEqual(world.screenRequests, asked, name)
                XCTAssertEqual(observation.status, status, name)
            } else {
                XCTAssertEqual(Array(changes.values.dropFirst(3)), [.shared(Fixture.display)], name)
            }
            observation.stop()
        }
    }

    func testSharingThatBeganBeforeTheRecordingIsFollowedAndItsEndFindsTheCallWindowAtOnce() async throws {
        let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        let shares: [(MeetingVideoSource, [MeetingVideoListedWindow])] = [
            (Fixture.display, [Fixture.frame()]),
            (.window(Fixture.shared), [Fixture.frame(area), Fixture.sharedRow(area)]),
        ]
        for (source, windows) in shares {
            let world = self.hiddenWorld(windows), service = self.service()
            let (observation, changes) = try self.observe(world, service)
            await self.run(service, from: 0, through: 0)
            XCTAssertEqual(changes.values, [.shared(source)])
            await self.run(service, from: 2, through: 62)
            XCTAssertEqual(changes.values, [.shared(source)], "Searches that find nothing change nothing")
            XCTAssertEqual(world.requests.count, 19)

            world.isOnScreen = true
            world.windows = [Fixture.sharedRow(area)]
            await self.run(service, from: 64, through: 64)
            XCTAssertEqual(changes.values, [.shared(source), .waiting, .source(.window(Fixture.window))])
            XCTAssertEqual(world.requests.count, 20)
            observation.stop()
        }
    }

    func testTheEndOfSharingWithoutACallWindowClosesTheScreenAndSearchesQuickly() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 62)
        world.windows = []
        await self.run(service, from: 64, through: 64)
        XCTAssertEqual(changes.values, [.shared(Fixture.display), .waiting])
        world.isOnScreen = true
        await self.run(service, from: 66, through: 66)
        XCTAssertEqual(changes.values, [.shared(Fixture.display), .waiting, .source(.window(Fixture.window))])
        observation.stop()
    }

    func testAnUnansweredSearchDoesNotInterruptSharing() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        world.show(nil)
        await self.run(service, from: 6, through: 40)
        XCTAssertEqual(changes.values, [.shared(Fixture.display)])
        observation.stop()
    }

    func testSharingIsFollowedWhenTheFirstSearchIsUnansweredAndTheScheduleStays() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        world.show(nil)
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(changes.values, [.shared(Fixture.display)])
        XCTAssertEqual(world.requests.count, 1)
        await self.run(service, from: 0.25, through: 29.75, step: 0.25)
        XCTAssertEqual(world.requests.count, 15)
        await self.run(service, from: 30, through: 60, step: 0.25)
        XCTAssertEqual(world.requests.count, 19)
        XCTAssertEqual(changes.values, [.shared(Fixture.display)])
        observation.stop()
    }

    func testABlinkingFrameReadsTheButtonsAtMostOnceASecond() async throws {
        for (step, checks) in [(0.25, 61), (2, 31)] {
            let world = self.hiddenWorld([]), service = self.service()
            let (observation, _) = try self.observe(world, service)
            var reads: [Double] = []
            for uptime in stride(from: 0, through: 60, by: step) {
                world.windows = observation.status == .shared(Fixture.display) ? [] : [Fixture.frame()]
                let before = world.requests.count
                await self.run(service, from: uptime, through: uptime)
                reads += Array(repeating: uptime, count: world.requests.count - before)
            }
            XCTAssertEqual(reads.count, checks, "step \(step)")
            XCTAssertTrue(zip(reads, reads.dropFirst()).allSatisfy { $1 - $0 >= 1 }, "step \(step)")
            observation.stop()
        }
    }

    func testACallWindowFoundWhileSharingDoesNotChangeTheSource() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        world.accessibilityOmitsHiddenWindow = false
        await self.run(service, from: 6, through: 30)
        XCTAssertEqual(world.requests.last, 7)
        XCTAssertEqual(changes.values, [.shared(Fixture.display)])
        world.isOnScreen = true
        await self.run(service, from: 32, through: 32)
        XCTAssertEqual(changes.values, [.shared(Fixture.display), .source(.window(Fixture.window))])
        observation.stop()
    }

    func testACallWindowInSightIsFoundBeforeTheScreenIsTaken() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        world.isOnScreen = true
        world.show([])
        let (observation, changes) = try self.observe(world, service)
        world.windows = []
        await self.run(service, from: 0, through: 60)
        world.show(["Leave"])
        world.windows = [Fixture.frame()]
        await self.run(service, from: 62, through: 70)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        observation.stop()
    }

    func testWithoutACallWindowAnyDoubtWaits() async throws {
        let chosen = Fixture.selection(processID: 42), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        let doubts: [(String, MeetingApplicationIdentity?, (VideoWindowTestWorld) -> Void)] = [
            ("no frame", nil, { $0.windows = [Fixture.sharedRow(Fixture.monitor.frame)] }),
            ("part of the screen", nil, { $0.windows = [Fixture.frame(area)] }),
            ("two programs share", nil, { $0.windows = [Fixture.frame(), Fixture.frame(processID: 43)] }),
            ("another program", nil, { $0.windows = [Fixture.frame(processID: 77)] }),
            ("not the recorded program", chosen, { $0.windows = [Fixture.frame(processID: 43)] }),
            ("no windows", nil, { $0.windows = nil }),
            ("no monitors", nil, { $0.monitors = nil }),
        ]
        for (name, application, change) in doubts {
            let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
            world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.calls, 43)]
            world.show([], processID: 43)
            change(world)
            let (observation, changes) = try self.observe(world, service, application: application)
            await self.run(service, from: 0, through: 20)
            XCTAssertEqual(changes.values, [], name)
            XCTAssertEqual(observation.status, .waiting, name)
            XCTAssertGreaterThan(world.screenRequests[1], 0, name)
            observation.stop()
        }
    }

    func testSharingWithoutACallWindowAsksOnlyWhatItNeeds() async throws {
        let other = Fixture.selection(Fixture.other, processID: 50)
        let cases: [(String, MeetingApplicationIdentity?, (VideoWindowTestWorld) -> Void)] = [
            ("no accessibility", nil, { $0.accessibilityTrusted = false }),
            ("no frame title", nil, { $0.sharingFrameTitle = nil }),
            ("frame title of another module", other, { $0.owners.append(Fixture.owner(Fixture.other, 50)) }),
            ("program is not running", nil, { $0.owners = [] }),
        ]
        for (name, application, change) in cases {
            let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
            change(world)
            let (observation, _) = try self.observe(world, service, application: application)
            await self.run(service, from: 0, through: 60, step: 0.25)
            XCTAssertEqual(world.screenRequests, [0, 0, 0], name)
            observation.stop()
        }
        for (step, checks) in [(0.25, 61), (2, 31)] {
            for windows in [[], [Fixture.frame()]] {
                let world = self.hiddenWorld(windows), service = self.service()
                let (observation, _) = try self.observe(world, service)
                await self.run(service, from: 0, through: 60, step: step)
                XCTAssertEqual(world.screenRequests, [0, checks, checks], "\(step) \(windows.count)")
                observation.stop()
            }
        }
    }

    func testAccessibilityTakenAwayWhileSharingWithoutACallWindowEndsIt() async throws {
        let world = self.hiddenWorld([Fixture.frame()]), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 62)
        let asked = world.screenRequests
        world.accessibilityTrusted = false
        await self.run(service, from: 64, through: 80)
        XCTAssertEqual(changes.values, [.shared(Fixture.display), .waiting, .accessibilityDenied])
        XCTAssertEqual(world.screenRequests, asked)
        observation.stop()
    }

    func testAnotherBundleIdentifierOfTheSharedWindowIsNoChange() async throws {
        let world = VideoWindowTestWorld(), service = self.service(), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        let (observation, changes) = try await self.share(world, service)
        for (uptime, bundle) in [(4.0, Fixture.shared.bundleIdentifier), (6, ""), (8, "com.example.unknown")] {
            world.windows = [Fixture.frame(area), Fixture.sharedRow(area, bundle: bundle)]
            await self.run(service, from: uptime, through: uptime)
        }
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .shared(Fixture.display), .shared(.window(Fixture.shared))])
        observation.stop()
    }

    func testSharingIsReportedBeforeASlowReadingOfTheButtons() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        world.sharingFrameTitle = Fixture.frameTitle
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 8)
        world.isOnScreen = false
        world.windows = [Fixture.frame()]
        let asked = self.expectation(description: "buttons")
        world.holdAnswers { asked.fulfill() }
        service.pollOnce(at: 10)
        await self.fulfillment(of: [asked], timeout: 5)
        XCTAssertEqual(changes.values.last, .shared(Fixture.display))
        let pending = service.videoWindowPoll, requests = world.screenRequests
        service.pollOnce(at: 12)
        XCTAssertEqual(service.videoWindowPoll, pending)
        XCTAssertEqual(world.screenRequests, requests)
        world.releaseAnswers()
        await pending?.value
        observation.stop()
    }

    func testALateSharingAnswerIsNotDeliveredAfterStop() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        world.sharingFrameTitle = Fixture.frameTitle
        world.isOnScreen = false
        world.windows = [Fixture.frame()]
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        let asked = self.expectation(description: "sharing check"), answer = DispatchSemaphore(value: 0)
        world.onScreenCheck = {
            asked.fulfill()
            answer.wait()
        }
        service.pollOnce(at: 10)
        await self.fulfillment(of: [asked], timeout: 5)
        let pending = service.videoWindowPoll
        observation.stop()
        answer.signal()
        await pending?.value
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window))])
        XCTAssertEqual(world.requests.count, 1, "The buttons are not read after the end either")
    }

    func testAPageIsRecordedOnlyOnceItsBrowserIsWatched() async throws {
        let world = self.pageWorld(), service = self.service()
        world.watch.answer = nil
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(world.watch.watched, [70])
        XCTAssertEqual(observation.status, .waiting)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)
        XCTAssertEqual(world.pageReads, [])
        world.watch.install(true)
        XCTAssertEqual(changes.values, [.source(.page(Fixture.page))])
        XCTAssertEqual(service.pollingIntervalNanoseconds, 1_000_000_000)
        observation.stop()
        XCTAssertEqual(world.watch.stops, 1)
        XCTAssertNil(service.pollingIntervalNanoseconds)
    }

    func testABrowserThatCannotBeWatchedGivesNoSource() async throws {
        let world = self.pageWorld(), service = self.service()
        world.watch.answer = false
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        XCTAssertEqual(changes.values, [])
        XCTAssertEqual(observation.status, .waiting)
        XCTAssertEqual(world.watch.watched, [70, 70, 70], "It is tried again with the next search")
        XCTAssertEqual(world.pageReads, [])
        observation.stop()
    }

    func testWithoutTheFlagTheBrowserIsNeverAsked() async throws {
        let world = self.pageWorld(), service = self.service()
        world.allowsPage = false
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 20)
        XCTAssertEqual(changes.values, [])
        XCTAssertEqual(world.pageSearches, 0)
        XCTAssertEqual(world.watch.watched, [])
        observation.stop()
    }

    func testThePageIsCheckedOftenOnlyWhilePicturesWait() async throws {
        let world = self.pageWorld(), service = self.service(), user = TestPageUser()
        let (observation, _) = try self.observe(world, service)
        observation.pageUser = user
        await self.run(service, from: 0, through: 0)
        try await self.settle(world, observation)

        func reads(from start: Double, through end: Double) async -> Int {
            let before = world.pageReads.count
            await self.run(service, from: start, through: end, step: 0.25)
            return world.pageReads.count - before
        }
        user.needsPageChecks = true
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        var count = await reads(from: 1, through: 1.75)
        XCTAssertEqual(count, 4)
        user.needsPageChecks = false
        XCTAssertEqual(service.pollingIntervalNanoseconds, 1_000_000_000)
        count = await reads(from: 3, through: 5.75)
        XCTAssertEqual(count, 3)
        user.needsPageChecks = true
        world.pageReading = .elsewhere
        _ = await reads(from: 6, through: 6)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 1_000_000_000, "Nothing can be recorded while another tab is open")
        count = await reads(from: 7, through: 9.75)
        XCTAssertEqual(count, 3)
        XCTAssertEqual(user.checks.last, .elsewhere)
        observation.stop()
    }

    func testChecksOfThePageLeaveTheMicrophoneItsScheduleAndReader() async throws {
        let polls = VideoWindowTestMicrophone()
        let service = MeetingCallObservationService(automaticScheduling: false, microphoneFactory: { _, _, _, _ in polls }, keyListenerFactory: { _ in VideoWindowTestKeys() })
        let world = self.pageWorld(), user = TestPageUser(), microphone = service.makeMicrophoneObservation(application: nil) { _ in }
        try microphone.start()
        let (observation, _) = try self.observe(world, service)
        observation.pageUser = user
        user.needsPageChecks = true
        await self.run(service, from: 0, through: 9.75, step: 0.25)
        XCTAssertEqual(polls.count, 40)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        user.needsPageChecks = false
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        observation.stop()
        await microphone.stop()
    }

    func testEveryChangeOfTheBrowserIsReportedAndCheckedAtOnce() async throws {
        let world = self.pageWorld(), service = self.service(), user = TestPageUser()
        let (observation, _) = try self.observe(world, service)
        observation.pageUser = user
        await self.run(service, from: 0, through: 0)
        try await self.settle(world, observation)
        for (name, isTitle) in [(kAXTitleChangedNotification, true), (kAXWindowMovedNotification, false)] {
            let before = world.pageReads.count
            world.watch.send(name as String)
            XCTAssertEqual(user.changes.last, isTitle)
            for check in observation.pageChecks { await check.value }
            XCTAssertEqual(world.pageReads.count, before + 1)
        }
        let before = world.pageReads.count
        world.watch.send(kAXTitleChangedNotification as String)
        world.watch.send(kAXTitleChangedNotification as String)
        while let check = observation.pageChecks.first { await check.value }
        XCTAssertEqual(world.pageReads.count, before + 2, "A check that already runs does not answer a later change")
        observation.stop()
        world.watch.send(kAXTitleChangedNotification as String)
        XCTAssertEqual(user.changes.count, 4)
    }

    func testASilentPageIsAskedOnceMoreAtOnceAndStaysTheSource() async throws {
        let world = self.pageWorld(), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        try await self.settle(world, observation)
        world.pageReading = .unanswered
        let before = world.pageReads.count
        await self.run(service, from: 1, through: 1)
        XCTAssertEqual(world.pageReads.count, before + 2)
        await self.run(service, from: 2, through: 2)
        XCTAssertEqual(world.pageReads.count, before + 3)
        XCTAssertEqual(changes.values, [.source(.page(Fixture.page))])
        observation.stop()
    }

    func testWhatThePageSharesGoesBeforeItEvenFromAnotherTab() async throws {
        let world = self.pageWorld(), service = self.service(), user = TestPageUser(), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        let (observation, changes) = try self.observe(world, service)
        observation.pageUser = user
        await self.run(service, from: 0, through: 1, step: 1)
        XCTAssertEqual(world.screenRequests[0], 0, "The page is in sight while it shares")
        XCTAssertEqual(user.sharingChecks, [])
        let page = MeetingVideoWindowStatus.source(.page(Fixture.page)), window = MeetingVideoWindowStatus.sharedFromPage(.window(Fixture.shared))
        world.windows = [Fixture.sharingBar(), Fixture.sharedRow(area), Fixture.mark(at: area)]
        await self.run(service, from: 2, through: 2)
        XCTAssertEqual(changes.values, [page, window])
        XCTAssertEqual(user.sharingChecks, [.stillShared])
        world.pageReading = .elsewhere
        world.pages = []
        await self.run(service, from: 3, through: 14, step: 1)
        XCTAssertEqual(changes.values, [page, window], "The user can leave the tab")
        world.pageReading = Fixture.shownPage
        world.windows = [Fixture.sharedRow(area)]
        await self.run(service, from: 15, through: 15)
        XCTAssertEqual(changes.values, [page, window, page])

        let screen = MeetingVideoWindowStatus.sharedFromPage(Fixture.browserScreen)
        world.windows = [Fixture.picker()]
        await self.run(service, from: 16, through: 17, step: 1)
        XCTAssertEqual(changes.values.count, 3)
        world.windows = [Fixture.sharingBar(number: 41)]
        await self.run(service, from: 18, through: 19, step: 1)
        XCTAssertEqual(changes.values.last, screen)
        world.windows = nil
        await self.run(service, from: 20, through: 20)
        XCTAssertEqual(changes.values.last, screen, "No answer lets nothing out, and the screen is not opened anew for it")
        XCTAssertEqual(user.sharingChecks.last, .unanswered)
        world.windows = []
        await self.run(service, from: 21, through: 21)
        XCTAssertEqual(changes.values.last, page)
        world.windows = [Fixture.sharingBar(number: 41)]
        await self.run(service, from: 22, through: 22)
        XCTAssertEqual(changes.values.last, screen)
        world.windowExists = false
        world.pages = []
        await self.run(service, from: 23, through: 41, step: 1)
        XCTAssertEqual(changes.values.last, .waiting, "The end of the call ends what it shares")
        observation.stop()
    }

    func testWhatThePageSharesIsCheckedOftenOnlyWhilePicturesWait() async throws {
        let world = self.pageWorld(), service = self.service(), user = TestPageUser()
        let (observation, _) = try self.observe(world, service)
        observation.pageUser = user
        world.windows = [Fixture.picker()]
        await self.run(service, from: 0, through: 1, step: 1)
        world.windows = [Fixture.sharingBar()]
        world.pageReading = .elsewhere
        await self.run(service, from: 2, through: 3, step: 1)
        for (needs, start, checks) in [(false, 4.0, 2), (true, 6.0, 8)] {
            user.needsPageChecks = needs
            XCTAssertEqual(service.pollingIntervalNanoseconds, needs ? 250_000_000 : 1_000_000_000)
            let shared = user.sharingChecks.count, pages = world.pageReads.count
            await self.run(service, from: start, through: start + 1.75, step: 0.25)
            XCTAssertEqual(user.sharingChecks.count - shared, checks)
            XCTAssertEqual(world.pageReads.count - pages, 2)
        }
        observation.stop()
    }

    func testASharedTabGoesBeforeTheCallWhileItIsOpen() async throws {
        let world = self.pageWorld(), service = self.service(), user = TestPageUser()
        let call = Fixture.tab(element: 1), same = Fixture.tab(), third = Fixture.tab(element: 6), look = Fixture.tab(element: 7)
        let (observation, changes) = try self.observe(world, service)
        observation.pageUser = user
        world.open([(call, .absent)])
        await self.run(service, from: 0, through: 5, step: 1)
        XCTAssertEqual(world.tabSearches, 1, "Without a new window nothing more is read")
        XCTAssertEqual(service.pollingIntervalNanoseconds, 1_000_000_000)
        let page = MeetingVideoWindowStatus.source(.page(Fixture.page)), tab = MeetingVideoWindowStatus.sharedFromPage(.page(same))
        world.open([(call, .absent)], picker: 50)
        await self.run(service, from: 6, through: 6)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        XCTAssertEqual(changes.values, [page])

        world.pages = []
        world.open([(same, .ofSharing)])
        await self.run(service, from: 6.25, through: 6.5, step: 0.25)
        XCTAssertEqual(changes.values, [page, tab], "The bar was never seen above the call")
        XCTAssertEqual(world.tabWatch.watched, [70])
        await self.run(service, from: 7.5, through: 7.5)
        XCTAssertEqual(user.sharingChecks.last, Fixture.pageUnderBar)
        world.tabWatch.send(kAXTitleChangedNotification as String)
        XCTAssertEqual(user.sharingChanges, [true])

        for (other, bar, start) in [(third, MeetingBrowserTab.Bar.other, 9.0), (look, .ofSharing, 15)] {
            world.open([(other, bar)])
            await self.run(service, from: start, through: start + 3, step: 1)
            XCTAssertEqual(changes.values.last, page, "\(bar)")
            XCTAssertEqual(user.checks.last, .elsewhere, "So the last picture stays")
            world.open([(same, .ofSharing)])
            await self.run(service, from: start + 4, through: start + 5, step: 1)
            XCTAssertEqual(changes.values.last, tab)
        }
        world.open([(call, .ofSharing)])
        await self.run(service, from: 25, through: 26, step: 1)
        XCTAssertEqual(changes.values.last, page)
        XCTAssertEqual(user.checks.last, Fixture.pageUnderBar)
        world.open([(same, .ofSharing)])
        await self.run(service, from: 27, through: 28, step: 1)
        world.silenceBrowser()
        await self.run(service, from: 29, through: 30, step: 1)
        XCTAssertEqual(changes.values.last, tab, "Without an answer the checks of the tab decide")
        XCTAssertEqual(user.sharingChecks.last, .unanswered)

        world.open([(call, .absent)])
        await self.run(service, from: 31, through: 32, step: 1)
        XCTAssertEqual(changes.values.last, page)
        let searches = world.tabSearches
        await self.run(service, from: 33, through: 36, step: 1)
        XCTAssertEqual(world.tabSearches, searches)
        observation.stop()
    }

    func testASharedTabNeedsItsNotificationsAndNoBarOfASharedWindow() async throws {
        let call = Fixture.tab(element: 1), other = Fixture.tab(18)
        for hasWindowBar in [false, true] {
            let world = self.pageWorld(), service = self.service()
            let (observation, changes) = try self.observe(world, service)
            world.open([(call, .absent), (other, .absent)], picker: 50)
            await self.run(service, from: 0, through: 1, step: 1)
            world.open([(call, .ofSharing), (other, .ofSharing)])
            if hasWindowBar { world.windows?.append(Fixture.sharingBar()) } else { world.tabWatch.answer = false }
            await self.run(service, from: 2, through: 5, step: 1)
            XCTAssertEqual(changes.values, [.source(.page(Fixture.page))])
            world.windows = [Fixture.listed(call.window), Fixture.listed(other.window)]
            if !hasWindowBar { world.tabWatch.install(true) }
            await self.run(service, from: 6, through: 7, step: 1)
            XCTAssertEqual(changes.values.last, hasWindowBar ? .source(.page(Fixture.page)) : .sharedFromPage(.page(other)))
            observation.stop()
        }
    }

    func testASilentBrowserDoesNotHideTheCallOfAnApp() async throws {
        let world = self.pageWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.browser, 70), Fixture.owner(Fixture.calls, 42)]
        world.pages = nil
        world.show(["Leave"])
        let (observation, _) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(observation.status, .source(.window(Fixture.window)))
        observation.stop()

        world.pages = [Fixture.pageRow(.inCall)]
        world.show(nil)
        let (second, _) = try self.observe(world, service)
        await self.run(service, from: 10, through: 10)
        XCTAssertEqual(second.status, .waiting, "The app may have a call too")
        second.stop()
    }

    func testUrgentChecksOfThePageAreLimited() async throws {
        let world = self.pageWorld(), service = self.service()
        let (observation, _) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        try await self.settle(world, observation)
        for second in 1...2 {
            world.now = { CMTime(value: CMTimeValue(second), timescale: 1) }
            let before = world.pageReads.count
            for _ in 0..<30 {
                world.watch.send(kAXTitleChangedNotification as String)
                while let check = observation.pageChecks.first { await check.value }
            }
            XCTAssertEqual(world.pageReads.count - before, 10)
        }
        observation.stop()
    }

    func testAPageMovedToItsOwnWindowIsFoundByItsAddress() async throws {
        let world = self.pageWorld(), service = self.service()
        let moved = Fixture.page(.init(windowID: 18, processID: 70, bundleIdentifier: Fixture.browser), element: 2)
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        try await self.settle(world, observation)
        let searches = world.pageSearches
        world.pageReading = .elsewhere
        world.pages = []
        await self.run(service, from: 1, through: 4, step: 1)
        XCTAssertGreaterThan(world.pageSearches, searches)
        XCTAssertEqual(observation.status, .source(.page(Fixture.page)), "Another tab may be left again")
        world.pages = [Fixture.pageRow(.inCall, moved)]
        await self.run(service, from: 5, through: 8, step: 1)
        XCTAssertEqual(changes.values, [.source(.page(Fixture.page)), .source(.page(moved))])
        XCTAssertEqual(world.watch.watched, [70, 70])
        observation.stop()
    }

    func testThePageIsLostWithItsWindow() async throws {
        let world = self.pageWorld(), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        world.windowExists = false
        world.pages = []
        await self.run(service, from: 10, through: 10)
        XCTAssertEqual(changes.values, [.source(.page(Fixture.page)), .waiting])
        XCTAssertEqual(world.watch.stops, 1)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)
        observation.stop()
    }

    private func pageWorld() -> VideoWindowTestWorld {
        let world = VideoWindowTestWorld()
        world.showPage()
        return world
    }

    /// The first check of a found page is asked for beside the schedule.
    private func settle(_ world: VideoWindowTestWorld, _ observation: MeetingVideoWindowObservation) async throws {
        for _ in 0..<1000 where world.pageReads.isEmpty { await Task.yield() }
        XCTAssertFalse(world.pageReads.isEmpty)
        while let check = observation.pageChecks.first { await check.value }
    }

    func testAHiddenWindowStillExistsButOnlyForItsProcess() throws {
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let number = try XCTUnwrap(UInt32(exactly: window.windowNumber)), process = ProcessInfo.processInfo.processIdentifier
        func exists(_ windowID: UInt32, _ processID: Int32) -> Bool? {
            MeetingVideoWindowSources.windowExists(.init(windowID: windowID, processID: processID, bundleIdentifier: Fixture.calls))
        }
        XCTAssertEqual(exists(number, process), true)
        window.orderOut(nil)
        XCTAssertEqual(exists(number, process), true)
        XCTAssertEqual(MeetingVideoScreenReading.windows(ofProcess: process)?.first { $0.window.windowID == number }?.isOnScreen, false)
        XCTAssertEqual(MeetingVideoScreenReading.windows(ofProcess: process + 1)?.contains { $0.window.windowID == number }, false)
        XCTAssertEqual(exists(number, process + 1), false)
        XCTAssertEqual(exists(4_000_000_000, process), false)
    }

    private func service() -> MeetingCallObservationService { .init(automaticScheduling: false) }

    private func detected(_ windowID: UInt32) -> MeetingApplicationIdentity {
        var application = Fixture.selection(processID: 42)
        application.windowID = windowID
        return application
    }

    private func hiddenWorld(_ windows: [MeetingVideoListedWindow]) -> VideoWindowTestWorld {
        let world = VideoWindowTestWorld()
        world.show(["Leave"])
        world.sharingFrameTitle = Fixture.frameTitle
        world.accessibilityOmitsHiddenWindow = true
        world.isOnScreen = false
        world.windows = windows
        return world
    }

    private func observe(
        _ world: VideoWindowTestWorld,
        _ service: MeetingCallObservationService,
        application: MeetingApplicationIdentity? = nil,
        modules: MeetingCommunicationModuleSnapshot? = nil
    ) throws -> (MeetingVideoWindowObservation, VideoWindowTestChanges) {
        let changes = VideoWindowTestChanges()
        var sources = try world.sources()
        if let modules { sources.modules = modules }
        let observation = MeetingVideoWindowObservation(service: service, application: application, sources: sources) { changes.values.append($0) }
        self.observed = observation
        observation.start()
        return (observation, changes)
    }

    private func share(
        _ world: VideoWindowTestWorld,
        _ service: MeetingCallObservationService
    ) async throws -> (MeetingVideoWindowObservation, VideoWindowTestChanges) {
        world.show(["Leave"])
        world.sharingFrameTitle = Fixture.frameTitle
        world.isOnScreen = false
        world.windows = [Fixture.frame()]
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 2)
        XCTAssertEqual(changes.values, [.source(.window(Fixture.window)), .shared(Fixture.display)])
        return (observation, changes)
    }

    private func run(_ service: MeetingCallObservationService, from start: Double, through end: Double, step: Double = 2) async {
        for uptime in stride(from: start, through: end, by: step) {
            service.pollOnce(at: uptime)
            await service.videoWindowPoll?.value
            while let check = self.observed?.pageChecks.first { await check.value }
        }
    }
}

@MainActor
private final class VideoWindowTestChanges {
    var values: [MeetingVideoWindowStatus] = []
}

private final nonisolated class VideoWindowTestMicrophone: MeetingMicrophoneObservationPolling, @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0
    var count: Int { self.lock.withLock { self.polls } }
    func start() {}
    func requestPoll() { self.lock.withLock { self.polls += 1 } }
    func handleSharedPTT(_ event: MeetingMutePTTListener.Event) {}
    func stop() async {}
}

private final nonisolated class VideoWindowTestKeys: MeetingCallKeyListening {
    func start() -> Bool { false }
    func stop() {}
}

/// The notifications of the browser in the test's hands.
@MainActor
final class TestPageWatch: MeetingCallPageWatching {
    var answer: Bool? = true
    private(set) var watched: [Int32?] = []
    private(set) var stops = 0
    private var installed: (@MainActor (Bool) -> Void)?
    private var changed: (@MainActor (String) -> Void)?

    func observe(processID: Int32?, installed: @escaping @MainActor (Bool) -> Void, changed: @escaping @MainActor (String) -> Void) {
        self.watched.append(processID)
        self.installed = installed
        self.changed = changed
        if let answer { installed(answer) }
    }

    func stop() {
        self.stops += 1
        self.changed = nil
    }

    func install(_ isInstalled: Bool) { self.installed?(isInstalled) }
    func send(_ name: String) { self.changed?(name) }
}

private final nonisolated class TestPageUser: MeetingCallPageUser, @unchecked Sendable {
    private let lock = NSLock()
    private var needs = false
    private var readings: [MeetingCallPageReading] = []
    private var sharing: [MeetingCallPageReading] = []
    private var titles: [Bool] = []
    private var sharingTitles: [Bool] = []
    var sharingChanges: [Bool] { self.lock.withLock { self.sharingTitles } }
    var needsPageChecks: Bool {
        get { self.lock.withLock { self.needs } }
        set { self.lock.withLock { self.needs = newValue } }
    }
    var checks: [MeetingCallPageReading] { self.lock.withLock { self.readings } }
    var sharingChecks: [MeetingCallPageReading] { self.lock.withLock { self.sharing } }
    var changes: [Bool] { self.lock.withLock { self.titles } }
    func pageChanged(at time: CMTime, isTitle: Bool) { self.lock.withLock { self.titles.append(isTitle) } }
    func pageChecked(_ check: MeetingCallPageCheck) { self.lock.withLock { self.readings.append(check.reading) } }
    func sharingChecked(_ check: MeetingCallPageCheck) { self.lock.withLock { self.sharing.append(check.reading) } }
    func sharingChanged(at time: CMTime, isTitle: Bool) { self.lock.withLock { self.sharingTitles.append(isTitle) } }
}

final nonisolated class VideoWindowTestWorld: MeetingCommunicationObservationReading, @unchecked Sendable {
    private struct State {
        var owners = [MeetingVideoWindowFixture.owner(MeetingVideoWindowFixture.calls, 42)]
        var buttons: [Int32: [String]?] = [42: []]
        var controls: [CommunicationControlSnapshot]?
        var windowButtons: [UInt32: [String]]?
        var windowIdentifiers: [UInt32: String] = [:]
        var windowsCoincide = false
        var silentWindows: Set<UInt32> = []
        var windowExists: Bool? = true
        var sharingFrameTitle: String?
        var isOnScreen: Bool? = true
        var windows: [MeetingVideoListedWindow]? = []
        var monitors: [MeetingVideoMonitor]? = [MeetingVideoWindowFixture.monitor]
        var screenChecks = 0, windowLists = 0, monitorLists = 0
        var onScreenCheck: (@Sendable () -> Void)?
        var windowID: UInt32 = 7
        var windowTitle: String?
        var accessibilityTrusted = true
        var accessibilityOmitsHiddenWindow = false
        var requests: [UInt32?] = []
        var windowChecks = 0, lookups = 0, readerClears = 0
        var onRequest: (@Sendable () -> Void)?
        var onClear: (@Sendable () -> Void)?
        var held: [@Sendable () -> Void] = []
        var allowsPage = false
        var pages: [MeetingCommunicationObservation]? = []
        var pageReading = MeetingVideoWindowFixture.shownPage
        var pageReads: [MeetingCallPage] = []
        var pageSearches = 0
        var browser: MeetingBrowserWindows? = .init()
        var tabSearches = 0, tabReads = 0
        var now: @Sendable () -> CMTime = { .zero }
    }

    private let lock = NSLock()
    private var state = State()

    var requests: [UInt32?] { self.lock.withLock { self.state.requests } }
    var windowChecks: Int { self.lock.withLock { self.state.windowChecks } }
    var lookups: Int { self.lock.withLock { self.state.lookups } }
    var readerClears: Int { self.lock.withLock { self.state.readerClears } }
    var owners: [MeetingProcessOwner] {
        get { self.lock.withLock { self.state.owners } }
        set { self.lock.withLock { self.state.owners = newValue } }
    }
    /// Several windows of the program instead of one.
    var windowButtons: [UInt32: [String]]? {
        get { self.lock.withLock { self.state.windowButtons } }
        set { self.lock.withLock { self.state.windowButtons = newValue } }
    }
    /// Gives no answer when it is asked for alone.
    var silentWindows: Set<UInt32> {
        get { self.lock.withLock { self.state.silentWindows } }
        set { self.lock.withLock { self.state.silentWindows = newValue } }
    }
    var windowIdentifiers: [UInt32: String] {
        get { self.lock.withLock { self.state.windowIdentifiers } }
        set { self.lock.withLock { self.state.windowIdentifiers = newValue } }
    }
    var windowsCoincide: Bool {
        get { self.lock.withLock { self.state.windowsCoincide } }
        set { self.lock.withLock { self.state.windowsCoincide = newValue } }
    }
    /// Replaces the buttons of every program.
    var controls: [CommunicationControlSnapshot]? {
        get { self.lock.withLock { self.state.controls } }
        set { self.lock.withLock { self.state.controls = newValue } }
    }
    var windowExists: Bool? {
        get { self.lock.withLock { self.state.windowExists } }
        set { self.lock.withLock { self.state.windowExists = newValue } }
    }
    var screenRequests: [Int] { self.lock.withLock { [self.state.screenChecks, self.state.windowLists, self.state.monitorLists] } }
    var sharingFrameTitle: String? {
        get { self.lock.withLock { self.state.sharingFrameTitle } }
        set { self.lock.withLock { self.state.sharingFrameTitle = newValue } }
    }
    var isOnScreen: Bool? {
        get { self.lock.withLock { self.state.isOnScreen } }
        set { self.lock.withLock { self.state.isOnScreen = newValue } }
    }
    var windows: [MeetingVideoListedWindow]? {
        get { self.lock.withLock { self.state.windows } }
        set { self.lock.withLock { self.state.windows = newValue } }
    }
    var monitors: [MeetingVideoMonitor]? {
        get { self.lock.withLock { self.state.monitors } }
        set { self.lock.withLock { self.state.monitors = newValue } }
    }
    var onScreenCheck: (@Sendable () -> Void)? {
        get { self.lock.withLock { self.state.onScreenCheck } }
        set { self.lock.withLock { self.state.onScreenCheck = newValue } }
    }
    var windowID: UInt32 {
        get { self.lock.withLock { self.state.windowID } }
        set { self.lock.withLock { self.state.windowID = newValue } }
    }
    var windowTitle: String? {
        get { self.lock.withLock { self.state.windowTitle } }
        set { self.lock.withLock { self.state.windowTitle = newValue } }
    }
    var accessibilityTrusted: Bool {
        get { self.lock.withLock { self.state.accessibilityTrusted } }
        set { self.lock.withLock { self.state.accessibilityTrusted = newValue } }
    }
    var accessibilityOmitsHiddenWindow: Bool {
        get { self.lock.withLock { self.state.accessibilityOmitsHiddenWindow } }
        set { self.lock.withLock { self.state.accessibilityOmitsHiddenWindow = newValue } }
    }
    /// Before `sources()`: whether the invented calls may be recorded in the invented browser.
    var allowsPage: Bool {
        get { self.lock.withLock { self.state.allowsPage } }
        set { self.lock.withLock { self.state.allowsPage = newValue } }
    }
    var pages: [MeetingCommunicationObservation]? {
        get { self.lock.withLock { self.state.pages } }
        set { self.lock.withLock { self.state.pages = newValue } }
    }
    var pageReading: MeetingCallPageReading {
        get { self.lock.withLock { self.state.pageReading } }
        set { self.lock.withLock { self.state.pageReading = newValue } }
    }
    var pageReads: [MeetingCallPage] { self.lock.withLock { self.state.pageReads } }
    var tabSearches: Int { self.lock.withLock { self.state.tabSearches } }
    var tabReads: Int { self.lock.withLock { self.state.tabReads } }
    var pageSearches: Int { self.lock.withLock { self.state.pageSearches } }
    var now: @Sendable () -> CMTime {
        get { self.lock.withLock { self.state.now } }
        set { self.lock.withLock { self.state.now = newValue } }
    }
    @MainActor private(set) lazy var watch = TestPageWatch()
    @MainActor private(set) lazy var tabWatch = TestPageWatch()
    var onClear: (@Sendable () -> Void)? {
        get { self.lock.withLock { self.state.onClear } }
        set { self.lock.withLock { self.state.onClear = newValue } }
    }

    func show(_ buttons: [String]?, processID: Int32 = 42) {
        _ = self.lock.withLock { self.state.buttons.updateValue(buttons, forKey: processID) }
    }

    func showPage() {
        self.lock.withLock {
            self.state.allowsPage = true
            self.state.owners = [MeetingVideoWindowFixture.owner(MeetingVideoWindowFixture.browser, 70)]
            self.state.pages = [MeetingVideoWindowFixture.pageRow(.inCall)]
        }
    }

    /// The program of the call hides its window and draws a frame. Nil ends the sharing.
    func share(_ windows: [MeetingVideoListedWindow]?) {
        self.lock.withLock {
            self.state.isOnScreen = windows == nil
            self.state.windows = windows ?? []
        }
    }

    func holdAnswers(onRequest: @escaping @Sendable () -> Void) { self.lock.withLock { self.state.onRequest = onRequest } }

    func releaseAnswers() {
        let held = self.lock.withLock { () -> [@Sendable () -> Void] in
            defer { self.state.held = []; self.state.onRequest = nil }
            return self.state.held
        }
        held.forEach { $0() }
    }

    func sources() throws -> MeetingVideoWindowSources {
        try .init(
            modules: MeetingVideoWindowFixture.modules(allowsPage: self.allowsPage, sharingFrameTitle: self.sharingFrameTitle),
            reader: self,
            clearReader: {
                let onClear = self.lock.withLock { () -> (@Sendable () -> Void)? in
                    self.state.readerClears += 1
                    return self.state.onClear
                }
                onClear?()
            },
            runningOwners: { self.lock.withLock { self.state.lookups += 1; return self.state.owners } },
            windowExists: { _ in self.lock.withLock { self.state.windowChecks += 1; return self.state.windowExists } },
            isOnScreen: { _ in
                self.onScreenCheck?()
                return self.lock.withLock { self.state.screenChecks += 1; return self.state.isOnScreen }
            },
            listWindows: { self.lock.withLock { self.state.windowLists += 1; return self.state.windows } },
            listProgramWindows: { processID in
                let coincide = self.windowsCoincide
                return self.windowButtons?.keys.sorted().map { windowID in
                    .init(
                        window: .init(windowID: windowID, processID: processID, bundleIdentifier: ""),
                        layer: 0,
                        frame: CGRect(x: coincide ? 0 : Int(windowID) * 50, y: 0, width: 800, height: 600),
                        title: nil,
                        isOnScreen: false
                    )
                }
            },
            listMonitors: { self.lock.withLock { self.state.monitorLists += 1; return self.state.monitors } },
            accessibilityTrusted: { self.accessibilityTrusted },
            systemVersion: { 27 },
            watchBrowser: { $0.tabSigns == nil ? self.watch : self.tabWatch },
            now: { self.now() }
        )
    }

    func requestCallWindows(
        application: MeetingApplicationIdentity,
        modules: MeetingCommunicationModuleSnapshot,
        completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void
    ) {
        completion(self.lock.withLock { self.state.pageSearches += 1; return self.state.pages })
    }

    func readPage(_ page: MeetingCallPage, now: @escaping @Sendable () -> CMTime, completion: @escaping @Sendable (MeetingCallPageCheck) -> Void) {
        let reading = self.lock.withLock { () -> MeetingCallPageReading in
            if page.tabSigns != nil {
                self.state.tabReads += 1
                // The checks of a tab tell the truth about that tab alone.
                let isShared = self.state.browser?.tabs.contains { $0.page.isSamePage(as: page) && $0.bar == .ofSharing }
                return isShared.map { $0 ? MeetingVideoWindowFixture.pageUnderBar : .elsewhere } ?? .unanswered
            }
            self.state.pageReads.append(page)
            return self.state.pageReading
        }
        completion(.init(reading: reading, begunAt: now(), endedAt: now()))
    }

    func readWindows(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, completion: @escaping @Sendable (MeetingBrowserWindows?) -> Void) {
        completion(self.lock.withLock { self.state.tabSearches += 1; return self.state.browser })
    }

    func silenceBrowser() { self.lock.withLock { self.state.browser = nil } }

    /// What the browser shows in its windows, by the page and the bar above it. The call is in the window of its page.
    func open(_ tabs: [(MeetingCallPage, MeetingBrowserTab.Bar)], picker: UInt32? = nil) {
        let call = MeetingVideoWindowFixture.tab(element: 1), shown = tabs.first { $0.0.isSamePage(as: call) }
        self.lock.withLock {
            self.state.browser = .init(tabs: tabs.map { .init(page: $0.0, bar: $0.1) }, pickers: picker.map { [$0] } ?? [])
            let windows = tabs.map(\.0.window) + (picker.map { [.init(windowID: $0, processID: 70, bundleIdentifier: call.window.bundleIdentifier)] } ?? [])
            self.state.windows = windows.map(MeetingVideoWindowFixture.listed)
            self.state.pageReading = switch shown?.1 {
            case nil: .elsewhere
            case .absent?: MeetingVideoWindowFixture.shownPage
            default: MeetingVideoWindowFixture.pageUnderBar
            }
        }
    }

    func request(
        application: MeetingApplicationIdentity,
        boundWindowID: UInt32?,
        boundDocument: String?,
        allowFocusedBrowserWindow: Bool,
        modules: MeetingCommunicationModuleSnapshot,
        completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void
    ) {
        let processID = application.processID ?? 0
        let (labels, omitsWindow, onRequest) = self.lock.withLock { () -> ([String]?, Bool, (@Sendable () -> Void)?) in
            self.state.requests.append(boundWindowID)
            let omitsWindow = self.state.accessibilityOmitsHiddenWindow && self.state.isOnScreen != true
            return (self.state.buttons[processID] ?? nil, omitsWindow, self.state.onRequest)
        }
        let windowID = self.windowID, windowTitle = self.windowTitle, controls = self.controls
        let several = self.windowButtons, identifiers = self.windowIdentifiers
        let isSilent = boundWindowID.map(self.silentWindows.contains) ?? false
        let rows = (isSilent ? nil : labels).map { labels -> [MeetingCommunicationObservation] in
            if omitsWindow { return [] }
            if let several {
                return several.filter { boundWindowID == nil || $0.key == boundWindowID }.compactMap { windowID, labels in
                    let snapshot = CommunicationObservationSnapshot(
                        bundleIdentifier: application.bundleIdentifier,
                        processID: processID,
                        windowID: windowID,
                        windowIdentifier: identifiers[windowID],
                        controls: labels.map { .init(role: "AXButton", labels: [$0]) }
                    )
                    return modules.resolve(snapshot).map { .init(snapshot: snapshot, evidence: $0, acquiredAtHostTime: 0) }
                }
            }
            let snapshot = CommunicationObservationSnapshot(
                bundleIdentifier: application.bundleIdentifier,
                processID: processID,
                windowID: windowID,
                windowTitle: windowTitle,
                controls: controls ?? labels.map { .init(role: "AXButton", labels: [$0]) }
            )
            return modules.resolve(snapshot).map { [.init(snapshot: snapshot, evidence: $0, acquiredAtHostTime: 0)] } ?? []
        }
        guard let onRequest else { completion(rows); return }
        self.lock.withLock { self.state.held.append { completion(rows) } }
        onRequest()
    }

    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool { false }
}
