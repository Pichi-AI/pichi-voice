@testable import FluidVoice_Debug
import Foundation
import ScreenCaptureKit
import XCTest

final class MeetingScreenTargetTests: XCTestCase {
    private let generation = UUID()
    private let left = MeetingVideoWindow.Display(id: 8, bounds: .init(rect: CGRect(x: -1440, y: 120, width: 1440, height: 900)), rotation: 0, serial: 12)
    private let right = MeetingVideoWindow.Display(id: 9, bounds: .init(rect: CGRect(x: 0, y: 0, width: 1920, height: 1080)), rotation: 0, serial: 13)

    private func window(_ id: UInt32, pid: Int32 = 33) -> MeetingVideoWindow {
        MeetingVideoWindow(id: id, processID: pid, bundleID: "example.app", application: "Example", title: "Private slide", generation: generation)
    }

    private var choices: [MeetingVideoWindow] {
        MeetingWindowScreenSource.screenChoices(
            displays: [left, right],
            windows: [
                (window(1), left.frame), (window(2), left.frame), (window(3), right.frame),
                (window(4, pid: 34), left.frame), (window(5, pid: 35), right.frame)
            ],
            generation: generation,
            processStart: { $0 == 35 ? nil : 100 }
        )
    }

    func testOnlyVisibleProcessDisplayPairsAndIndependentlyChosenWindows() {
        XCTAssertEqual(choices.filter { $0.screenTarget == .display }.compactMap(\.displayID), [8, 9])
        let apps = choices.filter { $0.screenTarget == .application }
        XCTAssertEqual(apps.map(\.processID), [33, 34, 33])
        XCTAssertEqual(apps.compactMap(\.displayID), [8, 8, 9])
        XCTAssertTrue(apps.allSatisfy { $0.title == "Example" && $0.generation == generation })
        let windows = choices.filter { $0.screenTarget == .window }
        XCTAssertEqual(windows.map(\.id), [1, 2, 3, 4])
        XCTAssertTrue(windows.allSatisfy { $0.displayID == nil && $0.title == "Private slide" })
    }

    func testLocalRegionReachesScreenCaptureKitAndEncoderWithoutSound() throws {
        let screen = try XCTUnwrap(choices.first { $0.screenTarget == .display })
        XCTAssertEqual(screen.displaySize, left.frame.size)
        let crop = try XCTUnwrap(screen.cropping(to: CGRect(x: 12.2, y: 9.1, width: 800.9, height: 400.9)))
        XCTAssertEqual(crop.screenTarget, .region)
        XCTAssertEqual(crop.displayID, left.id)
        XCTAssertNil(screen.sourceRect)
        let source = MeetingWindowScreenSource(window: crop)
        let (config, encoding) = source.configuration(size: left.frame.size, quality: .p720)
        XCTAssertEqual(config.sourceRect, CGRect(x: 13, y: 10, width: 800, height: 400))
        XCTAssertEqual(config.width, 1280)
        XCTAssertEqual(config.height, 640)
        XCTAssertEqual(config.width, encoding.width)
        XCTAssertEqual(config.height, encoding.height)
        XCTAssertEqual(config.queueDepth, 3)
        XCTAssertTrue(config.showsCursor)
        XCTAssertEqual(encoding.fps, 10)
        XCTAssertEqual(encoding.bitsPerSecond, 650_000)
        let (_, detailed) = source.configuration(size: left.frame.size, quality: .p1080)
        XCTAssertEqual(detailed.fps, 15)
        XCTAssertEqual(detailed.bitsPerSecond, 1_400_000)
        let (meeting, baseline) = MeetingWindowScreenSource(window: window(1)).configuration(size: left.frame.size, quality: .p720)
        XCTAssertFalse(meeting.showsCursor)
        XCTAssertEqual(baseline.fps, Int32(MeetingVideoQuality.p720.fps))
        XCTAssertFalse(config.capturesAudio)
        XCTAssertFalse(config.captureMicrophone)
        XCTAssertFalse(config.includeChildWindows)
        XCTAssertFalse(choices.contains { $0.screenTarget != .display && $0.cropping(to: config.sourceRect) != nil })
        XCTAssertNil(crop.cropping(to: CGRect(x: 0, y: 0, width: 1440, height: 900)))
    }

    func testInvalidCropsNeverBecomeFullDisplay() throws {
        let screen = try XCTUnwrap(choices.first { $0.screenTarget == .display })
        for invalid in [CGRect.zero, .null, .infinite, CGRect(x: -1, y: 0, width: 400, height: 300),
                        CGRect(x: 0, y: 0, width: 1441, height: 50), CGRect(x: 5, y: 890, width: 50, height: 11),
                        CGRect(x: 5, y: 9, width: -4, height: 8), CGRect(x: CGFloat.nan, y: 0, width: 20, height: 20),
                        CGRect(x: 0, y: 1, width: 1, height: 12)] {
            XCTAssertNil(screen.cropping(to: invalid))
            var malformed = screen
            malformed.screenSelection = .region(left, .init(rect: invalid))
            XCTAssertFalse(malformed.matchesSource(currentDisplay: left, startedMicros: nil))
        }
    }

    func testDisplayLossOrProcessReuseCannotWidenSelection() throws {
        let screen = try XCTUnwrap(choices.first { $0.screenTarget == .display })
        let region = try XCTUnwrap(screen.cropping(to: CGRect(x: 1, y: 2, width: 300, height: 400)))
        let app = try XCTUnwrap(choices.first { $0.screenTarget == .application })
        let replacement = MeetingVideoWindow.Display(id: left.id, bounds: left.bounds, rotation: 0, serial: 999)
        for source in [screen, region, app] {
            XCTAssertTrue(source.matchesSource(currentDisplay: left, startedMicros: 100))
            XCTAssertFalse(source.matchesSource(currentDisplay: nil, startedMicros: 100))
            XCTAssertFalse(source.matchesSource(currentDisplay: right, startedMicros: 100))
            XCTAssertFalse(source.matchesSource(currentDisplay: replacement, startedMicros: 100))
        }
        XCTAssertFalse(app.matchesSource(currentDisplay: left, startedMicros: nil))
        XCTAssertFalse(app.matchesSource(currentDisplay: left, startedMicros: 101))
        let explicit = try XCTUnwrap(choices.first { $0.screenTarget == .window })
        XCTAssertTrue(explicit.matchesWindow(id: 1, pid: 33, title: explicit.title))
        XCTAssertFalse(explicit.matchesWindow(id: 1, pid: 33, title: "Updated"))
        XCTAssertFalse(explicit.matchesWindow(id: 2, pid: 33, title: explicit.title))
        XCTAssertFalse(explicit.matchesWindow(id: 1, pid: 34, title: explicit.title))
        XCTAssertFalse(explicit.matchesSource(currentDisplay: nil, startedMicros: 101))
        XCTAssertFalse(window(1).matchesWindow(id: 1, pid: 33, title: "Updated"))
        XCTAssertTrue(window(1).matchesWindow(id: 1, pid: 33, title: "Private slide"))
    }

    func testMeetingTitlesDoNotProveRoomIdentityInEitherWindowPicker() {
        let names = ["Google Meet", "Meet - abc-defg-hij", "Meet - xyz-abcd-efg", "Meet \u{2013} Weekly", "Meet: Weekly"]
        for bundle in ["com.google.Chrome", "example.editor"] {
            for before in names {
                var selection = MeetingVideoWindow(
                    id: 1,
                    processID: 33,
                    bundleID: bundle,
                    application: "Example",
                    title: before,
                    generation: UUID()
                )
                for explicit in [false, true] {
                    if explicit { selection.screenSelection = .window(startedMicros: 8) }
                    for after in names {
                        XCTAssertEqual(selection.matchesWindow(id: 1, pid: 33, title: after), before == after)
                    }
                    for other in ["Inbox", "Meeting notes", "Meet the team", "", " ", nil] as [String?] {
                        XCTAssertFalse(selection.matchesWindow(id: 1, pid: 33, title: other))
                    }
                    XCTAssertFalse(selection.matchesWindow(id: 2, pid: 33, title: before))
                }
            }
        }
    }

    func testSeparateScreenConsentStillRequiresRetainedUnencryptedFiles() {
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "", displayName: "")
        var config = MeetingCaptureConfiguration(mode: .systemAudio, title: "Synthetic", microphone: mic)
        for choice in choices {
            config.windowVideo = choice
            config.audioStorageMode = .memoryOnly
            XCTAssertFalse(choice.permitsVideo(in: config))
            config.audioStorageMode = .retainedFiles
            config.requiresEncryptedPersistence = true
            XCTAssertFalse(choice.permitsVideo(in: config))
            config.requiresEncryptedPersistence = nil
            XCTAssertTrue(choice.permitsVideo(in: config))
        }
    }

    func testScreenConsentIsTransientAndIndependentOfAudioButMeetingsStayBound() throws {
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "", displayName: "")
        var config = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic", microphone: mic)
        let meeting = window(1)
        XCTAssertNil(meeting.screenTarget)
        XCTAssertFalse(meeting.permitsVideo(in: config))
        let screen = try XCTUnwrap(choices.first { $0.screenTarget == .display })
        let region = try XCTUnwrap(screen.cropping(to: CGRect(x: 10, y: 20, width: 640, height: 480)))
        for choice in choices + [region] {
            config.windowVideo = choice
            XCTAssertTrue(choice.permitsVideo(in: config))
            let encoded = try JSONEncoder().encode(config)
            XCTAssertNil(try JSONDecoder().decode(MeetingCaptureConfiguration.self, from: encoded).windowVideo)
            XCTAssertFalse(try XCTUnwrap(String(data: encoded, encoding: .utf8)).contains("Private slide"))
        }
        config.mode = .onlineCall
        config.application = .init(bundleIdentifier: "example.app", processID: 34, displayName: "Other")
        XCTAssertFalse(meeting.permitsVideo(in: config))
        XCTAssertTrue(region.permitsVideo(in: config))
        config.application?.processID = 33
        XCTAssertTrue(meeting.permitsVideo(in: config))
    }
}
